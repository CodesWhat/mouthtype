import AppKit
import Foundation
import MouthtypeTestSupport
import Testing
@testable import MouthtypeMac

@MainActor
private final class RecordingClipboard: ClipboardWriting {
    var written: [String] = []
    func write(_ text: String) { written.append(text) }
}

/// A real pill, card window and presenter wired the way the app wires them, on one skin, size and readout colour.
@MainActor
private final class HiFiRig {
    let pill: PillController
    let cards = DeliveryCardController()
    let presenter: DeliveryCardPresenter
    let clipboard = RecordingClipboard()
    let defaults: UserDefaults
    var dismissed = 0

    init(skin: String = "hifi", size: String = "small", readout: PillReadoutColour = .amber) {
        _ = NSApplication.shared
        FontRegistry.registerBundledFonts()
        let defaults = TestDefaults.make("card-hifi-test")
        self.defaults = defaults
        defaults.set(skin, forKey: "pillSkin")
        defaults.set(size, forKey: "pillSize")
        defaults.set(readout.rawValue, forKey: PillReadoutPreference.key)
        pill = PillController(level: { .silence }, defaults: defaults)
        pill.cardSettle = 0
        presenter = DeliveryCardPresenter(surface: cards, clipboard: clipboard, clock: FakeClock(start: 0))
        cards.defaults = defaults
        cards.anchor = { [weak pill] in pill?.cardAnchor(keeping: $0) }
        cards.onAction = { [weak presenter] in presenter?.perform($0) }
        cards.onDismiss = { [weak self] in
            self?.dismissed += 1
            self?.presenter.userDismissed()
        }
    }

    func finish() {
        presenter.dismiss()
        pill.hide()
    }
}

@MainActor
private func hifiView(_ card: DeliveryCard, scale: PillScale = .small, readout: PillReadoutColour = .amber) -> DeliveryCardView {
    _ = NSApplication.shared
    FontRegistry.registerBundledFonts()
    let view = DeliveryCardView(frame: .zero)
    view.configure(style: .hifi, scale: scale, embedded: false, readout: readout)
    view.render(CardViewState(card: card), typography: Typography.current())
    return view
}

/// How many pixels of `image` are exactly `hex`.
private func pixelCount(_ image: CGImage?, hex: String) -> Int {
    guard let image,
        let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let data = context.data
    else { return 0 }
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let value = UInt32(hex.dropFirst(), radix: 16) ?? 0
    let (r, g, b) = (UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF))
    let bytes = data.assumingMemoryBound(to: UInt8.self)
    var count = 0
    for index in 0..<(image.width * image.height) where bytes[index * 4 + 3] == 255 && bytes[index * 4] == r && bytes[index * 4 + 1] == g && bytes[index * 4 + 2] == b {
        count += 1
    }
    return count
}

@MainActor
@Suite struct HiFiCardTests {
    private let longTranscript =
        String(repeating: "Please send the revised mockups to Sean before Friday and copy the design channel on it. ", count: 6)
        + String(repeating: "Supercalifragilisticexpialidocious", count: 4)

    private func event(_ type: NSEvent.EventType, in view: NSView, at point: CGPoint, window: NSWindow?) throws -> NSEvent {
        try #require(
            NSEvent.mouseEvent(
                with: type, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 0, windowNumber: window?.windowNumber ?? 0,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
    }

    private func click(_ control: NSView, window: NSWindow?) throws {
        let middle = CGPoint(x: control.bounds.midX, y: control.bounds.midY)
        control.mouseDown(with: try event(.leftMouseDown, in: control, at: middle, window: window))
        control.mouseUp(with: try event(.leftMouseUp, in: control, at: middle, window: window))
    }

    // MARK: Which card

    @Test func theHiFiSkinDrawsItsOwnCardAndTheOthersDoNot() {
        #expect(PillSkinKind.hifi.cardStyle == .hifi && PillSkinKind.classic.cardStyle == .classic)
        let hifi = HiFiRig()
        hifi.presenter.present(.pasteFailed("Send the notes."))
        #expect(hifi.cards.view.style == .hifi && hifi.cards.view.showsHiFi && !hifi.cards.isMerged)
        #expect(hifi.cards.panel.isVisible && hifi.cards.view.hifi?.isHidden == false)
        hifi.finish()
        let classic = HiFiRig(skin: "classic")
        classic.presenter.present(.pasteFailed("Send the notes."))
        #expect(classic.cards.view.style == .classic && !classic.cards.view.showsHiFi)
        #expect(classic.cards.view.hifi?.isHidden ?? true)
        classic.finish()
    }

    @Test func theHiFiSkinCanDrawTheNoAccessibilityCard() throws {
        #expect(HiFiCardView.canRender(.needsAccessibility("Send the notes."), assets: try #require(HiFiCardAssets.shared(.standard))))
        let rig = HiFiRig()
        rig.presenter.present(.needsAccessibility("Send the notes."))
        #expect(rig.cards.view.showsHiFi)
        rig.finish()
    }

    @Test func theCardKnowsTheReadoutColourFromTheSetting() throws {
        for colour in PillReadoutColour.allCases {
            let rig = HiFiRig(readout: colour)
            let anchor = try #require(rig.pill.cardAnchor())
            #expect(anchor.readout == colour)
            rig.presenter.present(.pasteFailed("Send the notes."))
            #expect(rig.cards.view.hifiReadout == colour && rig.cards.view.hifi?.readout == colour)
            rig.finish()
        }
    }

    // MARK: Layout

    @Test func theCardIsAWholeNumberOfArtPixelsFromItsSizesOwnArt() throws {
        for card in [DeliveryCard.pasteFailed(longTranscript), .pasteFailed("Hi"), .cancelled(), .rememberSpelling(SpellingPair(heard: "Shawn", corrected: "Sean")), .micDisconnected(seconds: 4)] {
            for (scale, width, buttonHeight) in [(PillScale.small, 224, 22), (.standard, 336, 28), (.large, 448, 37)] {
                let view = hifiView(card, scale: scale)
                let hifi = try #require(view.hifi)
                let frames = try #require(hifi.frames)
                #expect(hifi.assets.size == scale && frames.width == width)
                #expect(view.faceSize == CGSize(width: width, height: frames.height))
                // Everything sits inside the window, buttons clear the VFD and each other.
                let bounds = PillLayout.Rect(x: 0, y: 0, w: frames.width, h: frames.height)
                for rect in [frames.close, frames.closeHit] + frames.buttons + [frames.vfd, frames.warning].compactMap({ $0 }) {
                    #expect(rect.x >= bounds.x && rect.y >= bounds.y && rect.x + rect.w <= bounds.w && rect.y + rect.h <= bounds.h)
                }
                if let vfd = frames.vfd, let first = frames.buttons.first { #expect(first.y >= vfd.y + vfd.h) }
                for (a, b) in zip(frames.buttons, frames.buttons.dropFirst()) { #expect(a.x + a.w < b.x) }
                // Button views are one point per art pixel.
                for button in hifi.buttonViews.values {
                    #expect(button.frame.width == button.frame.width.rounded() && button.frame.height == CGFloat(buttonHeight))
                }
            }
        }
    }

    @Test func theTitleTheTextAndTheButtonsShareALeftEdge() throws {
        for scale in [PillScale.small, .standard, .large] {
            for card in [DeliveryCard.pasteFailed("Send the notes."), .rememberSpelling(SpellingPair(heard: "Shawn", corrected: "Sean"))] {
                let hifi = try #require(hifiView(card, scale: scale).hifi)
                let frames = try #require(hifi.frames)
                let edge = Int(frames.textOrigin.x)
                #expect(Int(frames.titleOrigin.x) == edge && frames.buttons.first?.x == edge, "\(scale)")
            }
        }
    }

    @Test func aFailuresWarningSignFollowsItsTitleClearOfTheCloseButton() throws {
        for scale in [PillScale.small, .standard, .large] {
            let failed = try #require(hifiView(.notLanded("Send the notes."), scale: scale).hifi)
            let frames = try #require(failed.frames)
            let warning = try #require(frames.warning)
            let titleEnd = Int(frames.titleOrigin.x) + failed.assets.labelFont.width(of: failed.title)
            #expect(warning.x == titleEnd + failed.assets.metrics.warnGap)
            #expect(warning.x + warning.w < frames.closeHit.x)
            let question = try #require(hifiView(.rememberSpelling(SpellingPair(heard: "Shawn", corrected: "Sean")), scale: scale).hifi)
            #expect(question.frames?.warning == nil)
            #expect(try #require(hifiView(.cancelled(), scale: scale).hifi).frames?.warning == nil)
        }
    }

    @Test func thePasteKeysAreDrawnWithTheCommandGlyphAndSpokenInWords() throws {
        let card = DeliveryCard.needsAccessibility("Send the notes.")
        for scale in [PillScale.small, .standard, .large] {
            let view = hifiView(card, scale: scale)
            let hifi = try #require(view.hifi)
            #expect(view.showsHiFi && hifi.title.contains("\u{2318}V") && !hifi.title.uppercased().contains("CMD"))
            let face = hifi.assets.labelFont
            #expect(face.metrics.chars.contains("\u{2318}"))
            let glyph = face.image(for: "\u{2318}", color: PillLayout.color(hex: "#ffffff"))
            #expect(pixelCount(glyph, hex: "#ffffff") > 20)
            #expect(hifi.accessibilityLabel()?.contains("Command V") == true)
        }
    }

    @Test func littTextHasEnoughContrastOnTheWindowInEveryColour() throws {
        func luminance(_ hex: String) -> Double {
            let value = UInt32(hex.dropFirst(), radix: 16) ?? 0
            let channels = [16, 8, 0].map { shift -> Double in
                let c = Double((value >> shift) & 0xFF) / 255
                return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2]
        }
        for scale in [PillScale.small, .standard, .large] {
            let colors = try PillAssets.loadHiFi(scale).layout.colors
            let window = luminance(colors.windowBackground)
            for colour in PillReadoutColour.allCases {
                let palette = colour.palette(base: colors)
                for ink in [palette.text, palette.normal, palette.hot, palette.error] {
                    #expect((luminance(ink) + 0.05) / (window + 0.05) >= 4.5, "\(colour) \(ink)")
                }
            }
        }
    }

    @Test func thePanelKeepsTheSharedWidthsAtBothSizes() {
        for (size, width) in [("small", CGFloat(224)), ("standard", 336), ("large", 448)] {
            let rig = HiFiRig(size: size)
            rig.presenter.present(.pasteFailed("Send the notes."))
            #expect(rig.cards.view.faceSize.width == width)
            #expect(rig.cards.panel.frame.width == width + 2 * CardLayout.shadowMargin * (width / 224))
            rig.finish()
        }
    }

    // MARK: Actions

    @Test func copyCopiesTheOriginalCaseText() throws {
        let text = "Send the mockups to Sean, “cafe-side”, before Friday."
        let rig = HiFiRig()
        rig.presenter.present(.pasteFailed(text))
        let copy = try #require(rig.cards.view.hifi?.buttonViews[.copy])
        #expect(rig.cards.view.hifi?.lines.map { HiFiCardText.text(of: $0) }.joined(separator: " ").contains("Sean") == true)
        try click(copy, window: rig.cards.panel)
        #expect(rig.clipboard.written == [text])
        #expect(rig.cards.view.hifi?.buttonViews[.copy]?.label == "COPIED")
        rig.finish()
    }

    @Test func theCloseButtonDismissesAndEveryButtonKeepsItsRealLabelForVoiceOver() throws {
        let rig = HiFiRig()
        rig.presenter.present(.rememberSpelling(SpellingPair(heard: "Shawn", corrected: "Sean")))
        let hifi = try #require(rig.cards.view.hifi)
        #expect(hifi.buttonViews[.save]?.accessibilityLabel() == "Save" && hifi.buttonViews[.notNow]?.accessibilityLabel() == "Not now")
        #expect(hifi.buttonViews[.save]?.accessibilityRole() == .button && hifi.buttonViews[.save]?.isAccessibilityElement() == true)
        #expect(hifi.buttonViews[.save]?.label == "SAVE" && hifi.buttonViews[.notNow]?.label == "NOT NOW")
        #expect(hifi.closeView.accessibilityLabel() == "Dismiss" && hifi.accessibilityLabel() == "Remember this spelling?")
        #expect(hifi.spokenText == "Shawn to Sean")
        try click(hifi.closeView, window: rig.cards.panel)
        #expect(rig.dismissed == 1)
        rig.finish()
    }

    @Test func voiceOverReadsTheOriginalCaseTranscript() throws {
        let view = hifiView(.pasteFailed("Send the mockups to Sean."))
        #expect(try #require(view.hifi).spokenText == "Send the mockups to Sean.")
    }

    @Test func theUndoCountdownShowsOnTheButtonAndDrainsTheBar() throws {
        let view = hifiView(.cancelled())
        let hifi = try #require(view.hifi)
        #expect(hifi.frames?.bar != nil && hifi.frames?.vfd != nil)
        #expect(hifi.buttonViews[.undo]?.label == "UNDO 5S" && hifi.buttonViews[.undo]?.accessibilityLabel() == "Undo 5s")
        let full = hifi.faceImage
        hifi.tick(remaining: 2.2, fraction: 0.44)
        #expect(hifi.buttonViews[.undo]?.label == "UNDO 3S")
        #expect(hifi.faceImage != nil && pixelCount(hifi.faceImage, hex: "#ffb02e") < pixelCount(full, hex: "#ffb02e"))
        #expect(HiFiCardLayout.litSegments(fraction: 1, count: 50) == 50 && HiFiCardLayout.litSegments(fraction: 0, count: 50) == 0)
        #expect(HiFiCardLayout.litSegments(fraction: 0.001, count: 50) == 1)
    }

    // MARK: Colour

    @Test func theReadoutColourTintsTheTextAndTheBar() throws {
        for colour in PillReadoutColour.allCases {
            let view = hifiView(.pasteFailed("Send the notes."), readout: colour)
            let hifi = try #require(view.hifi)
            let palette = colour.palette(base: try #require(HiFiCardAssets.shared(.standard)).pill.layout.colors)
            #expect(hifi.textColor == PillLayout.color(hex: palette.text))
            #expect(pixelCount(hifi.faceImage, hex: palette.text) > 40)
            if colour != .amber { #expect(pixelCount(hifi.faceImage, hex: "#ffb02e") == 0) }
            let bar = hifiView(.cancelled(), readout: colour)
            #expect(pixelCount(bar.hifi?.faceImage, hex: palette.normal) > 100)
        }
    }

    @Test func theErrorColourIsDistinctFromTheReadoutColour() throws {
        for colour in PillReadoutColour.allCases {
            let card = DeliveryCard.notLanded("Send the notes.")
            let view = hifiView(card, readout: colour)
            let hifi = try #require(view.hifi)
            let palette = colour.palette(base: try #require(HiFiCardAssets.shared(.standard)).pill.layout.colors)
            #expect(hifi.errorColor != hifi.textColor && palette.error != palette.text && palette.error != palette.normal)
            #expect(hifi.titleColor(for: card) == hifi.errorColor)
            #expect(hifi.titleColor(for: .rememberSpelling(SpellingPair(heard: "Shawn", corrected: "Sean"))) != hifi.errorColor)
            #expect(hifi.errorHex == (colour == .red ? "#ff6b5e" : palette.error))
            #expect(pixelCount(hifi.faceImage, hex: hifi.errorHex) > 20)
        }
    }

    // MARK: Text

    @Test func aLongTranscriptWrapsByWordAndNeverTruncates() throws {
        let view = hifiView(.pasteFailed(longTranscript))
        let hifi = try #require(view.hifi)
        let metrics = try #require(HiFiCardAssets.shared(.standard)).bodyFont.metrics
        let drawn = hifi.lines.map { HiFiCardText.text(of: $0) }
        let maxWidth = HiFiCardLayout.textMaxWidth(try #require(HiFiCardAssets.shared(.standard)).metrics)
        #expect(drawn.allSatisfy { metrics.width(of: $0) <= maxWidth })
        #expect(!drawn.joined().contains("\u{2026}") && !drawn.joined().contains("..."))
        // Every character of the original is in there, in order, ignoring the spaces the wraps ate.
        let original = HiFiCardText.display(longTranscript.trimmingCharacters(in: .whitespaces), metrics: metrics).filter { $0 != " " }
        #expect(drawn.joined().filter { $0 != " " } == original)
        // Whole words stay whole: the over-long word is the only one split.
        let words = Set(longTranscript.split(separator: " ").map(String.init))
        let split = drawn.flatMap { $0.split(separator: " ") }.filter { !words.contains(String($0)) }
        #expect(split.allSatisfy { $0.contains("Supercali") || "Supercalifragilisticexpialidocious".contains($0) })
        #expect(hifi.lines.count > 5 && hifi.vfdLinesVisible == 5)
    }

    @Test func aLongTranscriptScrollsByWholeLinesInsideTheFiveLineCap() throws {
        let hifi = try #require(hifiView(.pasteFailed(longTranscript)).hifi)
        #expect(hifi.scrollOffset == 0)
        let before = hifi.faceImage
        hifi.scrollLines(by: 2)
        #expect(hifi.scrollOffset == 2 && hifi.faceImage != before)
        hifi.scrollLines(by: 1000)
        #expect(hifi.scrollOffset == hifi.lines.count - 5)
        hifi.scrollLines(by: -1000)
        #expect(hifi.scrollOffset == 0 && hifi.frames?.visibleLines == 5)
        let short = try #require(hifiView(.pasteFailed("Short.")).hifi)
        short.scrollLines(by: 3)
        #expect(short.scrollOffset == 0 && short.frames?.visibleLines == 1)
    }

    @Test func wrapSplitsAnOverLongWordAndKeepsParagraphs() throws {
        let metrics = try #require(HiFiCardAssets.shared(.standard)).labelFont.metrics
        let lines = HiFiCardText.wrap([("AAAAAAAAAAAAAAAAAAAA B\nC", .normal)], metrics: metrics, maxWidth: 9 * 8 - 1)
        #expect(lines.map { HiFiCardText.text(of: $0) } == ["AAAAAAAA", "AAAAAAAA", "AAAA B", "C"])
        #expect(HiFiCardText.wrap([("", .normal)], metrics: metrics, maxWidth: 100).map { HiFiCardText.text(of: $0) } == [""])
    }

    @Test func displayTextKeepsItsCaseInTheMixedFaceAndCapitalisesForTheCapsFace() throws {
        let assets = try #require(HiFiCardAssets.shared(.standard))
        let caps = assets.labelFont.metrics, body = assets.bodyFont.metrics
        let typed = "Cafe “quoted” \u{2192} it\u{2019}s\u{2026}"
        #expect(HiFiCardText.display(typed, metrics: body) == "Cafe \"quoted\" \u{2192} it's...")
        #expect(HiFiCardText.display(typed, metrics: caps) == "CAFE \"QUOTED\" \u{2192} IT'S...")
        #expect(HiFiCardText.display("日本", metrics: body) == "??")
        // A letter the mixed face has no glyph for is not swapped for other letters.
        #expect(!HiFiCardText.canDraw("Straße", metrics: body))
    }

    /// French, Spanish, German, Polish and Vietnamese words: the faces hold no accented glyph, typed composed or not.
    @Test(arguments: ["café", "cafe\u{301}", "Ça va", "mañana", "¿Qué?", "Köln", "Straße", "żółć", "Łódź", "tiếng Việt", "😀"])
    func aLetterTheFaceHasNoGlyphForCantBeDrawn(text: String) throws {
        let assets = try #require(HiFiCardAssets.shared(.standard))
        #expect(!HiFiCardText.canDraw(text, metrics: assets.bodyFont.metrics))
        // The title face is capitals only, and capitals write ß as SS, which is right German.
        if !text.contains("ß") { #expect(!HiFiCardText.canDraw(text, metrics: assets.labelFont.metrics)) }
    }

    @Test(arguments: ["Send the notes by 5.", "“Quoted” and ‘single’", "it\u{2019}s 9\u{2013}5 \u{2014} done\u{2026}"])
    func plainEnglishWithCurlyQuotesAndDashesStaysDrawable(text: String) throws {
        let assets = try #require(HiFiCardAssets.shared(.standard))
        #expect(HiFiCardText.canDraw(text, metrics: assets.bodyFont.metrics))
        #expect(HiFiCardText.canDraw(text, metrics: assets.labelFont.metrics))
        #expect(try #require(hifiView(.pasteFailed(text)).hifi).isHidden == false)
    }

    @Test func lineEndingsAreNormalizedBeforeDrawing() throws {
        let metrics = try #require(HiFiCardAssets.shared(.standard)).bodyFont.metrics
        #expect(HiFiCardText.display("one\r\ntwo\rthree\nfour", metrics: metrics) == "one\ntwo\nthree\nfour")
        let hifi = try #require(hifiView(.pasteFailed("First line\r\nSecond line\r\n\r\nFourth")).hifi)
        let drawn = hifi.lines.map { HiFiCardText.text(of: $0) }
        #expect(drawn == ["First line", "Second line", "", "Fourth"] && !drawn.joined().contains("?"))
    }

    @Test func theFacesHaveTheArrow() throws {
        for scale in [PillScale.small, .standard, .large] {
            let assets = try #require(HiFiCardAssets.shared(scale))
            #expect(assets.labelFont.metrics.chars.contains("\u{2192}") && assets.bodyFont.metrics.chars.contains("\u{2192}"))
            #expect(HiFiCardText.canDraw("heard \u{2192} wrote", metrics: assets.bodyFont.metrics))
            #expect(assets.bodyFont.image(for: "\u{2192}", color: PillLayout.color(hex: "#ffffff")) != nil)
            let pair = try #require(hifiView(.rememberSpelling(SpellingPair(heard: "Shawn", corrected: "Sean")), scale: scale).hifi)
            // The header's second line is in the panel too, above the pair, so the pair is the last line.
            let drawn = try #require(pair.lines.last.map { HiFiCardText.text(of: $0) })
            #expect(drawn == "Shawn \u{2192} Sean" && !drawn.contains("->"))
        }
    }

    // MARK: Fallback

    @Test func textThePixelFaceCantDrawFallsBackToTheClassicCardForThatDelivery() throws {
        let view = hifiView(.pasteFailed("Hello there."))
        #expect(view.showsHiFi && view.hifiCanDraw)
        let hifiSize = view.faceSize
        for text in ["こんにちは、世界", "Привет мир", "Straße", "Un café, s'il vous plaît", "50 \u{20AC} \u{2022} done", "emoji \u{1F600}"] {
            let card = DeliveryCard.pasteFailed(text)
            view.render(CardViewState(card: card), typography: Typography.current())
            #expect(!view.showsHiFi && !view.hifiCanDraw && view.hifi?.isHidden == true, "\(text)")
            #expect(view.faceSize != .zero && view.faceSize != hifiSize)
            #expect(view.center(of: .copy) != nil)
        }
        let header = DeliveryCard(kind: .pasteFailed, header: "Paste failed\n東京", transcript: "ok", actions: [.copy], countdown: nil)
        view.render(CardViewState(card: header), typography: Typography.current())
        #expect(!view.showsHiFi)
        let pair = DeliveryCard.rememberSpelling(SpellingPair(heard: "Shawn", corrected: "Шон"))
        view.render(CardViewState(card: pair), typography: Typography.current())
        #expect(!view.showsHiFi)
        view.render(CardViewState(card: .pasteFailed("Back to “plain” English \u{2014} done.")), typography: Typography.current())
        #expect(view.showsHiFi && view.hifi?.isHidden == false && view.faceSize.width == 224)
    }

    @Test func aFallbackDeliveryStillShowsAndCopiesTheOriginalText() throws {
        let rig = HiFiRig()
        let text = "これは日本語です。"
        rig.presenter.present(.pasteFailed(text))
        #expect(rig.cards.view.style == .hifi && !rig.cards.view.showsHiFi && rig.cards.panel.isVisible)
        let frame = try #require(rig.cards.view.buttonFrames[.copy])
        #expect(rig.cards.view.hitTest(CGPoint(x: frame.midX, y: frame.midY)) is CardButtonView)
        rig.presenter.perform(.copy)
        #expect(rig.clipboard.written == [text])
        rig.finish()
    }

    // MARK: Hit areas

    private static let buttonCards: [(card: DeliveryCard, actions: [CardAction])] = [
        (.pasteFailed("Send the notes."), [.copy]),
        (.cancelled(), [.undo]),
        (.recoverOffer(seconds: 12, ago: 30, older: 0), [.recover, .discard]),
        (.micDisconnected(seconds: 4), [.insert, .discard]),
        (.rememberSpelling(SpellingPair(heard: "Shawn", corrected: "Sean")), [.save, .notNow]),
        (.forgetSpelling(SpellingPair(heard: "Shawn", corrected: "Sean")), [.forget, .keep]),
    ]

    @Test func everyButtonIsHitAndFiresAtStandardAndLarge() throws {
        for scale in [PillScale.small, .standard, .large] {
            for entry in Self.buttonCards {
                let view = hifiView(entry.card, scale: scale)
                let hifi = try #require(view.hifi)
                var fired: [CardAction] = []
                view.onAction = { fired.append($0) }
                #expect(Set(hifi.buttonViews.keys) == Set(entry.actions))
                for action in entry.actions {
                    let button = try #require(hifi.buttonViews[action])
                    let frame = try #require(view.buttonFrames[action])
                    let center = try #require(view.center(of: action))
                    #expect(frame.contains(center))
                    // The centre and all four inner corners land on this button.
                    for point in [
                        CGPoint(x: frame.midX, y: frame.midY), CGPoint(x: frame.minX + 1, y: frame.minY + 1),
                        CGPoint(x: frame.maxX - 1, y: frame.minY + 1), CGPoint(x: frame.minX + 1, y: frame.maxY - 1),
                        CGPoint(x: frame.maxX - 1, y: frame.maxY - 1),
                    ] {
                        #expect(view.hitTest(point) === button, "\(action) at \(scale)")
                    }
                    fired = []
                    try click(button, window: nil)
                    #expect(fired == [action], "\(action) at \(scale)")
                }
            }
        }
    }

    @Test func theCloseButtonHitAreaIsAtLeast24PointsAtBothSizes() throws {
        for scale in [PillScale.small, .standard, .large] {
            for card in [DeliveryCard.pasteFailed("Hi"), .cancelled(), .recoverOffer(seconds: 12, ago: 30, older: 0)] {
                let view = hifiView(card, scale: scale)
                let hifi = try #require(view.hifi)
                var dismissed = 0
                view.onDismiss = { dismissed += 1 }
                let frame = view.dismissFrame
                #expect(frame.width >= 24 * scale.factor && frame.height >= 24 * scale.factor, "\(scale)")
                #expect(view.bounds.contains(frame))
                for point in [
                    CGPoint(x: frame.midX, y: frame.midY), CGPoint(x: frame.minX + 1, y: frame.minY + 1),
                    CGPoint(x: frame.maxX - 1, y: frame.maxY - 1),
                ] {
                    #expect(view.hitTest(point) === hifi.closeView)
                }
                try click(hifi.closeView, window: nil)
                #expect(dismissed == 1)
            }
        }
    }

    // MARK: Readout colour

    @Test func anOpenCardRepaintsWhenTheReadoutColourSettingChanges() throws {
        let rig = HiFiRig(readout: .amber)
        rig.presenter.present(.pasteFailed("Send the notes."))
        let hifi = try #require(rig.cards.view.hifi)
        let amber = hifi.faceImage
        #expect(rig.cards.view.hifiReadout == .amber)
        rig.cards.refreshReadoutColour()
        #expect(hifi.faceImage === amber)
        PillReadoutPreference.set(.coolWhite, in: rig.defaults)
        rig.cards.refreshReadoutColour()
        #expect(rig.cards.view.hifiReadout == .coolWhite && hifi.readout == .coolWhite && hifi.faceImage !== amber)
        let palette = PillReadoutColour.coolWhite.palette(base: try #require(HiFiCardAssets.shared(.standard)).pill.layout.colors)
        #expect(pixelCount(hifi.faceImage, hex: palette.text) > 40 && pixelCount(hifi.faceImage, hex: "#ffb02e") == 0)
        // A later redraw of the same card (a font change, say) keeps the new colour.
        rig.cards.render(CardViewState(card: .pasteFailed("Send the notes.")))
        #expect(rig.cards.view.hifiReadout == .coolWhite)
        rig.finish()
    }

    // MARK: Art

    @Test func eachSizesCardArtLoadsWithItsSlicesAndThePillsFaces() throws {
        for (scale, close, title, body) in [(PillScale.small, 13, 11, 14), (.standard, 19, 11, 14), (.large, 25, 15, 19)] {
            let assets = try #require(HiFiCardAssets.shared(scale))
            for name in ["frame", "button_up", "button_down", "vfd"] {
                let slices = try #require(assets.slices(of: name))
                let sprite = try #require(assets.spec.sprites[name])
                #expect(slices.left + slices.right < sprite.w && slices.top + slices.bottom < sprite.h)
            }
            #expect(assets.frame.width == 48 && assets.closeUp.width == close && assets.closeDown.height == close)
            #expect(assets.labelFont.metrics.cellHeight == title && assets.bodyFont.metrics.cellHeight == body)
            #expect(assets.pill.sprites["warn"] != nil)
            // Mixed case has both cases, the figures and every mark the capitals have.
            let chars = Set(assets.bodyFont.metrics.chars)
            #expect(Set("abcdefghijklmnopqrstuvwxyz").isSubset(of: chars))
            #expect(Set(assets.labelFont.metrics.chars).isSubset(of: chars))
        }
    }

    @Test func theLinuxArtStillRegeneratesByteForByte() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = root.appendingPathComponent("design/pill/export_linux.py")
        let shipped = root.appendingPathComponent("tools/omarchy-plugin/assets/hifi")
        guard FileManager.default.fileExists(atPath: script.path), FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("hifi-linux-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: output) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", script.path, output.path]
        process.standardOutput = FileHandle.nullDevice
        _ = try await runProcess(process)
        #expect(process.terminationStatus == 0)
        let names = try FileManager.default.contentsOfDirectory(atPath: shipped.path).sorted()
        #expect(try FileManager.default.contentsOfDirectory(atPath: output.path).sorted() == names && !names.isEmpty)
        for name in names {
            #expect(try Data(contentsOf: output.appendingPathComponent(name)) == Data(contentsOf: shipped.appendingPathComponent(name)), "\(name)")
        }
    }

    @Test func exportingTwiceChangesNoBytes() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = root.appendingPathComponent("design/pill/export.py")
        let output = root.appendingPathComponent("Sources/MouthtypeMac/Resources/Pill/hifi")
        guard FileManager.default.fileExists(atPath: script.path), FileManager.default.isExecutableFile(atPath: "/usr/bin/python3") else { return }
        func snapshot() throws -> [String: Data] {
            let files = try #require(FileManager.default.enumerator(at: output, includingPropertiesForKeys: nil))
            var result: [String: Data] = [:]
            for case let url as URL in files where !url.hasDirectoryPath { result[url.path] = try Data(contentsOf: url) }
            return result
        }
        func export() async throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-I", script.path]
            process.standardOutput = FileHandle.nullDevice
            _ = try await runProcess(process)
            #expect(process.terminationStatus == 0)
        }
        let before = try snapshot()
        try await export()
        let first = try snapshot()
        try await export()
        let second = try snapshot()
        #expect(first == before && first == second)
        for suffix in ["hifi/card/frame.png", "hifi/small/card/frame.png", "hifi/large/card/frame.png", "hifi/large/font-m.png"] {
            #expect(first.keys.contains { $0.hasSuffix(suffix) }, "\(suffix)")
        }
    }
}
